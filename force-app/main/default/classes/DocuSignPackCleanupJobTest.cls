@isTest
private class DocuSignPackCleanupJobTest {

    private static final String ENVELOPE_ID = '0ade2791-774f-8cbe-819a-5d5b13ca05be';

    @testSetup
    static void makeData() {
        Id rtId = Schema.SObjectType.Case.getRecordTypeInfosByDeveloperName().get('LoanFinanceServiceRequest').getRecordTypeId();
        Account acc = (Account) TestDataFactory.createSObject(
            new Account(CIF__pc = '123456', CustomerStatus__c = null, Subscription_Model__pc = 'ila',
                        Archived__pc = false, Region_Flag__pc = 'Bahrain'),
            'TestFactoryDefaults.AccountDefaults', true);
        acc = [SELECT Id, PersonContactId FROM Account WHERE Id = :acc.Id];
        TestDataFactory.createSObject(
            new Case(RecordTypeId = rtId, ContactId = acc.PersonContactId, AccountId = acc.Id, Case_Model__c = 'ila'),
            'TestFactoryDefaults.CaseDefaults', true);
    }

    private static Case getCase() {
        return [SELECT Id FROM Case LIMIT 1];
    }

    private static Account getAccount() {
        return [SELECT Id FROM Account LIMIT 1];
    }

    // Creates a file the same way DocuSignPackDownloadJob does (attached to the Case), or attached elsewhere.
    private static Id createFile(String title, String extension, Id attachTo) {
        ContentVersion cv = new ContentVersion(
            Title                  = title,
            PathOnClient           = title + '.' + extension,
            VersionData            = Blob.valueOf('%PDF-1.4 test'),
            FirstPublishLocationId = attachTo
        );
        insert cv;
        return [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;
    }

    private static Integer countDocs(Id docId) {
        return [SELECT COUNT() FROM ContentDocument WHERE Id = :docId];
    }

    private static void runCleanup(Id docId) {
        Test.startTest();
        System.enqueueJob(new DocuSignPackCleanupJob(docId, getCase().Id));
        Test.stopTest();
    }

    private static String packTitle(String suffix) {
        return DocuSignPackDownloadJob.FILE_TITLE_PREFIX + ENVELOPE_ID + ' - ' + suffix;
    }

    @isTest
    static void deletesTheDownloadedPackFromTheCase() {
        Id docId = createFile(packTitle('2026-12-08 10-00-00'), 'pdf', getCase().Id);
        runCleanup(docId);
        System.assertEquals(0, countDocs(docId), 'The downloaded pack should be deleted');
    }

    @isTest
    static void keepsOtherCaseFiles() {
        Id caseId  = getCase().Id;
        Id packId  = createFile(packTitle('1'), 'pdf', caseId);
        Id otherPack = createFile(packTitle('2'), 'pdf', caseId);
        Id chequeId  = createFile('BH2310061-ila_buraq_Manager\'s_Cheque', 'pdf', caseId);
        runCleanup(packId);
        System.assertEquals(0, countDocs(packId), 'The given pack should be deleted');
        System.assertEquals(1, countDocs(otherPack), 'Another pack on the Case must not be deleted');
        System.assertEquals(1, countDocs(chequeId), 'Other Case files must not be deleted');
        System.assertEquals(2, [SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId = :caseId]);
    }

    @isTest
    static void keepsFileWithAnotherTitle() {
        Id docId = createFile('CertificateOfCompletion_' + ENVELOPE_ID, 'pdf', getCase().Id);
        runCleanup(docId);
        System.assertEquals(1, countDocs(docId), 'Only loan pack files may be deleted');
    }

    @isTest
    static void keepsPackThatIsNotPdf() {
        Id docId = createFile(packTitle('1'), 'txt', getCase().Id);
        runCleanup(docId);
        System.assertEquals(1, countDocs(docId), 'Only PDF files may be deleted');
    }

    @isTest
    static void keepsPackNotOnThisCase() {
        Id docId = createFile(packTitle('1'), 'pdf', getAccount().Id);
        runCleanup(docId);
        System.assertEquals(1, countDocs(docId), 'A pack that is not on this Case must be kept');
    }

    @isTest
    static void keepsPackAlsoAttachedToAnotherRecord() {
        Id docId = createFile(packTitle('1'), 'pdf', getCase().Id);
        insert new ContentDocumentLink(ContentDocumentId = docId, LinkedEntityId = getAccount().Id, ShareType = 'V');
        runCleanup(docId);
        System.assertEquals(1, countDocs(docId), 'A pack also attached to another record must be kept');
    }

    @isTest
    static void deletesPrivateViewerFileWithoutCase() {
        Id docId = createFile(DocuSignDocumentViewerController.FILE_TITLE_PREFIX + 'Loan Application Form_ila', 'pdf', null);
        Test.startTest();
        System.enqueueJob(new DocuSignPackCleanupJob(docId, null));
        Test.stopTest();
        System.assertEquals(0, countDocs(docId), 'A private View Documents file should be deleted');
    }

    @isTest
    static void keepsViewerFileAttachedToARecordWhenNoCase() {
        Id docId = createFile(DocuSignDocumentViewerController.FILE_TITLE_PREFIX + 'Promissory Note', 'pdf', getCase().Id);
        Test.startTest();
        System.enqueueJob(new DocuSignPackCleanupJob(docId, null));
        Test.stopTest();
        System.assertEquals(1, countDocs(docId), 'Without a Case, a file attached to any record must be kept');
    }

    @isTest
    static void keepsPrivateFileWithAnotherTitleWhenNoCase() {
        Id docId = createFile('Promissory Note', 'pdf', null);
        Test.startTest();
        System.enqueueJob(new DocuSignPackCleanupJob(docId, null));
        Test.stopTest();
        System.assertEquals(1, countDocs(docId), 'Only files with a DocuSign temporary prefix may be deleted');
    }

    @isTest
    static void nullIdsDeleteNothing() {
        System.assertEquals(false, DocuSignPackCleanupJob.isDownloadedPack(null, getCase().Id));
        System.assertEquals(false, DocuSignPackCleanupJob.isDownloadedPack(null, null));
    }
}
