import { api } from 'lwc';
import LightningModal from 'lightning/modal';

/**
 * Full-screen window with one PDF (the combined signed documents of newLoanDocusignDocs) and a Download button.
 * Opened with NewLoanDocusignDocsPdfViewer.open({ size: 'full', label, description, pdfBlob, fileName }).
 */
export default class NewLoanDocusignDocsPdfViewer extends LightningModal {
    @api pdfBlob;
    @api fileName;
    pdfUrl;

    connectedCallback() {
        if (this.pdfBlob) {
            this.pdfUrl = URL.createObjectURL(this.pdfBlob);
        }
    }

    disconnectedCallback() {
        if (this.pdfUrl) {
            URL.revokeObjectURL(this.pdfUrl);
        }
    }

    handleDownload() {
        NewLoanDocusignDocsPdfViewer.saveBlob(this.pdfBlob, this.fileName);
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
        setTimeout(() => URL.revokeObjectURL(url), 60000);
    }
}
