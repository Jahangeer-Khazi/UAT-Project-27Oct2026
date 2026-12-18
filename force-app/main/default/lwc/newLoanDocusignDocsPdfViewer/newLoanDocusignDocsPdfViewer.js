import { api } from 'lwc';
import LightningModal from 'lightning/modal';

// Space around the viewer when it is not maximized
const MARGIN_TOP_PX = 16;
const MARGIN_SIDE_SHARE = 0.03; // of the screen width

/**
 * Full-screen window with one PDF (one document, or the combined documents of newLoanDocusignDocs):
 * Download, Maximize / Restore and Close (or Esc).
 * Opened with NewLoanDocusignDocsPdfViewer.open({ size: 'full', label, description, pdfBlob, fileName }).
 * Optional downloadBlob: the file that Download saves when it differs from the one shown (the document as it was received).
 * Optional beforeDownload: a function run before Download saves the file (the download audit); it returns a Promise of
 * true to save the file, or false to stop (the caller has shown the error).
 *
 * The standard modal body is too short for a PDF, so the viewer covers the screen itself (position: fixed).
 * Inside a Salesforce modal, "fixed" is measured from the modal's frame, not from the screen. The viewer therefore
 * measures where that frame starts and places itself in SCREEN coordinates (see viewerStyle).
 */
export default class NewLoanDocusignDocsPdfViewer extends LightningModal {
    @api pdfBlob;
    @api fileName;
    @api downloadBlob;
    @api beforeDownload;
    downloading = false;
    pdfUrl;
    maximized = false;
    measured = false;
    originX = 0;   // where "left: 0" of the viewer is on the screen
    originY = 0;   // where "top: 0" of the viewer is on the screen
    screenWidth = window.innerWidth;
    screenHeight = window.innerHeight;
    resizeHandler;
    remeasureTimer;

    connectedCallback() {
        if (this.pdfBlob) {
            this.pdfUrl = URL.createObjectURL(this.pdfBlob);
        }
        this.resizeHandler = () => this.remeasure();
        window.addEventListener('resize', this.resizeHandler);
        // The modal opens with a short animation: measure again once it has settled
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        this.remeasureTimer = setTimeout(() => this.remeasure(), 400);
    }

    disconnectedCallback() {
        window.removeEventListener('resize', this.resizeHandler);
        clearTimeout(this.remeasureTimer);
        if (this.pdfUrl) {
            URL.revokeObjectURL(this.pdfUrl);
        }
    }

    renderedCallback() {
        if (!this.measured) {
            // Rendered at left: 0 / top: 0 (hidden): its position on the screen is the frame's origin
            const viewer = this.template.querySelector('.pdf-viewer');
            if (viewer) {
                const rect = viewer.getBoundingClientRect();
                this.originX = rect.left;
                this.originY = rect.top;
                this.measured = true;
            }
        }
    }

    remeasure() {
        this.screenWidth = window.innerWidth;
        this.screenHeight = window.innerHeight;
        this.measured = false;
    }

    get viewerStyle() {
        if (!this.measured) {
            return 'left: 0; top: 0; width: 10px; height: 10px; visibility: hidden;';
        }
        const marginX = this.maximized ? 0 : Math.round(this.screenWidth * MARGIN_SIDE_SHARE);
        const marginY = this.maximized ? 0 : MARGIN_TOP_PX;
        return `left: ${marginX - this.originX}px; top: ${marginY - this.originY}px; `
            + `width: ${this.screenWidth - 2 * marginX}px; height: ${this.screenHeight - 2 * marginY}px;`;
    }

    get viewerClass() {
        return `pdf-viewer${this.maximized ? ' pdf-maximized' : ''}`;
    }

    get maximizeIcon() {
        return this.maximized ? 'utility:contract' : 'utility:expand';
    }

    get maximizeLabel() {
        return this.maximized ? 'Restore' : 'Maximize';
    }

    toggleMaximize() {
        this.maximized = !this.maximized;
    }

    async handleDownload() {
        if (this.downloading) {
            return; // a second click while the download is being recorded
        }
        this.downloading = true;
        try {
            if (this.beforeDownload && !(await this.beforeDownload())) {
                return;
            }
            NewLoanDocusignDocsPdfViewer.saveBlob(this.downloadBlob || this.pdfBlob, this.fileName);
        } finally {
            this.downloading = false;
        }
    }

    handleClose() {
        this.close();
    }

    // Saves a PDF Blob to the user's computer under this file name
    static saveBlob(blob, fileName) {
        const url = URL.createObjectURL(blob);
        const link = document.createElement('a');
        link.href = url;
        link.download = fileName;
        document.body.appendChild(link);
        link.click();
        document.body.removeChild(link);
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        setTimeout(() => URL.revokeObjectURL(url), 60000);
    }
}
